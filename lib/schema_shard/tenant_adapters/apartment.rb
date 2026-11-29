# frozen_string_literal: true

require_relative 'base'

module SchemaShard
  module TenantAdapters
    # Delegates tenant switching to ros-apartment (+::Apartment::Tenant.switch+).
    class Apartment < Base
      # Switches to +tenant+ for the duration of the block.
      #
      # Engines without namespace support (SQLite3, generic adapters) never delegate to
      # Apartment; they go through +db_adapter.switch_namespace+ so its fail-closed guards
      # (e.g. shared non-template SQLite shards) still apply.
      #
      # @param tenant [String]
      # @param conn [ActiveRecord::ConnectionAdapters::AbstractAdapter]
      # @param db_adapter [SchemaShard::DatabaseAdapters::Base]
      # @param shard_config [Hash, nil]
      # @yield the tenant-scoped block
      # @return [Object] the block's return value
      def switch(tenant, conn:, db_adapter:, shard_config: nil, &)
        unless db_adapter.supports_namespaces?
          return db_adapter.switch_namespace(
            conn, tenant, persistent_schemas: persistent_schemas, shard_config: shard_config, &
          )
        end

        ::Apartment::Tenant.switch(tenant, &)
      end

      def current(conn:, db_adapter:) # rubocop:disable Lint/UnusedMethodArgument
        return nil unless defined?(::Apartment::Tenant) && ::Apartment::Tenant.respond_to?(:current)

        ::Apartment::Tenant.current.to_s
      end

      def matches_current?(tenant, conn:, db_adapter:, live: false)
        super && db_adapter.namespace_matches?(conn, tenant, persistent_schemas: persistent_schemas, live: live)
      end

      # The shard's default (non-tenant) namespace.
      #
      # +Apartment.default_schema+ is a PostgreSQL schema name, so it is only honored for
      # PostgreSQL shards (or when +db_adapter+ is omitted, preserving legacy behavior).
      # Other engines use their own default (e.g. the MySQL shard's configured +database+).
      #
      # @param shard_config [Hash, nil]
      # @param db_adapter [SchemaShard::DatabaseAdapters::Base, nil]
      # @return [String, nil]
      def default_namespace(shard_config = nil, db_adapter: nil)
        if apartment_default_schema? && TenantAdapters.apartment_compatible?(db_adapter)
          ::Apartment.default_schema.to_s
        else
          super
        end
      end

      def persistent_schemas
        apt_schemas = if defined?(::Apartment) && ::Apartment.respond_to?(:persistent_schemas)
                        Array(::Apartment.persistent_schemas).map(&:to_s)
                      else
                        []
                      end
        (apt_schemas + super).uniq
      end

      def excluded_models
        apt_excluded = if defined?(::Apartment) && ::Apartment.respond_to?(:excluded_models)
                         Array(::Apartment.excluded_models).map(&:to_s)
                       else
                         []
                       end
        (apt_excluded + super).uniq
      end

      private

      def apartment_default_schema?
        defined?(::Apartment) && ::Apartment.respond_to?(:default_schema) &&
          !::Apartment.default_schema.nil? && !::Apartment.default_schema.to_s.empty?
      end
    end
  end
end
