# frozen_string_literal: true

module SchemaShard
  module TenantAdapters
    # Resolves the tenant adapter for the given configuration.
    #
    # In +:auto+ mode, the ros-apartment adapter is only selected when +::Apartment::Tenant+
    # is loaded AND the shard engine is PostgreSQL (or the engine is unknown, i.e. +db_adapter+
    # is omitted). Every other engine (MySQL/Trilogy, SQLite3, generic) uses {Native}, so a
    # PostgreSQL-configured Apartment never drives switching on a heterogeneous shard.
    #
    # @param configuration [SchemaShard::Configuration]
    # @param db_adapter [SchemaShard::DatabaseAdapters::Base, nil] the shard's database adapter;
    #   when +nil+, +:auto+ keeps the legacy engine-agnostic behavior.
    # @return [SchemaShard::TenantAdapters::Base] a tenant adapter instance (or the custom
    #   adapter object assigned to +configuration.tenant_adapter+).
    def self.resolve(configuration, db_adapter: nil)
      return None.new(configuration) if configuration.tenant_mode == :none

      case configuration.tenant_adapter
      when :auto
        if defined?(::Apartment::Tenant) && apartment_compatible?(db_adapter)
          Apartment.new(configuration)
        else
          Native.new(configuration)
        end
      when :apartment
        Apartment.new(configuration)
      when :native, :postgresql_schema
        Native.new(configuration)
      when :none
        None.new(configuration)
      else
        configuration.tenant_adapter
      end
    end

    # @api private
    def self.apartment_compatible?(db_adapter)
      db_adapter.nil? || db_adapter.is_a?(DatabaseAdapters::Postgresql)
    end

    class Base
      def initialize(configuration)
        @configuration = configuration
      end

      def switches_tenant?
        true
      end

      def switch(_tenant, conn:, db_adapter:, shard_config: nil) # rubocop:disable Lint/UnusedMethodArgument
        yield
      end

      def current(conn:, db_adapter:) # rubocop:disable Lint/UnusedMethodArgument
        nil
      end

      def matches_current?(tenant, conn:, db_adapter:, live: false) # rubocop:disable Lint/UnusedMethodArgument
        live_current = current(conn: conn, db_adapter: db_adapter)
        live_current.nil? || live_current.to_s == tenant.to_s
      end

      def default_namespace(shard_config = nil, db_adapter: nil)
        if db_adapter && shard_config
          db_adapter.default_namespace_for(shard_config, configured_default: @configuration.default_schema)
        else
          @configuration.default_schema.to_s
        end
      end

      def persistent_schemas
        Array(@configuration.persistent_schemas).map(&:to_s)
      end

      def excluded_models
        Array(@configuration.excluded_models).map(&:to_s)
      end
    end
  end
end
