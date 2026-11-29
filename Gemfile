# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

ar_constraint = ENV['ACTIVERECORD_VERSION'] ? ["~> #{ENV['ACTIVERECORD_VERSION']}.0"] : ['>= 8.0', '< 9.0']
if ENV['ACTIVERECORD_VERSION']
  gem 'activerecord', *ar_constraint
  gem 'activesupport', *ar_constraint
end

group :development, :test do
  gem 'mysql2', '~> 0.5', require: false if ENV['MYSQL_ADAPTER'] == 'mysql2'
  gem 'pg', '~> 1.5', require: false if ENV['PG_INTEGRATION'] == '1'
  gem 'railties', *ar_constraint, require: false
  gem 'rake', '~> 13.0'
  gem 'rspec', '~> 3.13'
  gem 'rubocop', '~> 1.65'
  gem 'sqlite3', '>= 2.0'
  gem 'trilogy', '~> 2.7', require: false if ENV['MYSQL_INTEGRATION'] == '1' && ENV['MYSQL_ADAPTER'] != 'mysql2'
end
