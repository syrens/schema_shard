# frozen_string_literal: true

require 'spec_helper'
require 'tempfile'

RSpec.describe SchemaShard::ConfigLoader do
  let(:configuration) { SchemaShard::Configuration.new }
  let(:loader) { described_class.new(configuration: configuration) }

  before do
    configuration.env = 'test'
  end

  it 'loads standard top-level YAML without a root key' do
    Tempfile.create(['shards', '.yml']) do |f|
      f.write(<<~YAML)
        test:
          shard01:
            adapter: postgresql
            host: localhost
            database: app_test
      YAML
      f.flush

      configuration.config_path = f.path
      cfg = loader.fetch!('shard01')
      expect(cfg['host']).to eq('localhost')
      expect(cfg).to be_frozen
    end
  end

  it 'supports custom config_root_key and resolves url: into adapter/host/database' do
    Tempfile.create(['shards', '.yml']) do |f|
      f.write(<<~YAML)
        custom_shards:
          test:
            shard01:
              url: postgres://readonly_user:secret@replica.internal:5432/app_test
      YAML
      f.flush

      configuration.config_path     = f.path
      configuration.config_root_key = 'custom_shards'
      cfg = loader.fetch!('shard01')
      expect(cfg['adapter']).to eq('postgresql')
      expect(cfg['host']).to eq('replica.internal')
      expect(cfg['database']).to eq('app_test')
      expect(cfg['username']).to eq('readonly_user')
    end
  end

  it 'supports in-memory Proc shard configuration' do
    configuration.shards = -> { { test: { replica: { adapter: 'sqlite3', database: ':memory:' } } } }
    cfg = loader.fetch!('replica')
    expect(cfg['adapter']).to eq('sqlite3')
  end

  it 'infers sqlite3 adapter for %{tenant} URL templates without explicit adapter key' do
    configuration.shards = { 'test' => { 'tenants' => { 'url' => 'sqlite3:///storage/%{tenant}.sqlite3' } } }
    cfg = loader.fetch!('tenants')
    expect(cfg['adapter']).to eq('sqlite3')
    expect(cfg['url']).to eq('sqlite3:///storage/%{tenant}.sqlite3')
  end

  describe 'negative paths' do
    it 'raises ArgumentError when shards.yml does not exist' do
      configuration.config_path = '/nonexistent/path/shards.yml'
      expect { loader.fetch!('shard01') }.to raise_error(ArgumentError, /shards\.yml not found/)
    end

    it 'raises ArgumentError when shards.yml has failing ERB' do
      Tempfile.create(['bad_erb', '.yml']) do |f|
        f.write("test:\n  shard01:\n    host: <%= raise 'erb_boom' %>\n")
        f.flush

        configuration.config_path = f.path
        expect { loader.fetch!('shard01') }.to raise_error(ArgumentError, /shards\.yml ERB evaluation failed.*erb_boom/)
      end
    end

    it 'raises ArgumentError when shards.yml contains malformed YAML' do
      Tempfile.create(['bad_yaml', '.yml']) do |f|
        f.write("test:\n  shard01: [\n")
        f.flush

        configuration.config_path = f.path
        expect { loader.fetch!('shard01') }.to raise_error(ArgumentError, /shards\.yml is malformed/)
      end
    end

    it 'raises ArgumentError when shards.yml does not parse to a Hash or misses config_root_key' do
      Tempfile.create(['scalar_yaml', '.yml']) do |f|
        f.write("- item1\n- item2\n")
        f.flush

        configuration.config_path = f.path
        expect { loader.fetch!('shard01') }.to raise_error(ArgumentError, /must parse to a YAML mapping/)
      end

      configuration.shards          = { 'other_root' => {} }
      configuration.config_root_key = 'expected_root'
      loader.reload!
      expect { loader.fetch!('shard01') }.to raise_error(ArgumentError, /missing required top-level 'expected_root'/)
    end

    it 'raises ArgumentError when environment key or shard key is missing' do
      configuration.shards = {
        'production' => {
          'shard01' => { 'adapter' => 'sqlite3', 'database' => ':memory:' }
        }
      }
      expect { loader.fetch!('shard01') }.to raise_error(ArgumentError, /Environment 'test' not found/)

      configuration.env = 'production'
      expect { loader.fetch!('missing_shard') }.to raise_error(ArgumentError, /Shard 'missing_shard' not found/)
    end
  end
end
