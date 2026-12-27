require 'spec_helper'

# We want to test the placeholder rewrite without booting AR.
# Stub `ActiveRecord` enough that the runtime file loads.
unless defined?(::ActiveRecord)
  module ActiveRecord
    class Base; end
    class StatementInvalid < StandardError; end
  end
end

unless defined?(::ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Array)
  module ActiveRecord
    module ConnectionAdapters
      module PostgreSQL
        module OID
          class Array
            def initialize(element_type)
              @element_type = element_type
            end
            attr_reader :element_type
          end
        end
      end
    end
    module Type
      class String
        def self.new = new_singleton
        @new_singleton = nil
        def self.new_singleton = (@new_singleton ||= allocate)
      end
      class Integer < String; end
      class Float < String; end
      class Boolean < String; end
    end
    module Relation
      class QueryAttribute
        def initialize(name, value, type)
          @name, @value, @type = name, value, type
        end
        attr_reader :name, :value, :type
      end
    end
  end
end

require 'jade-sql'
require 'jade-sql/runtime'

describe JadeSql::Runtime do
  describe '.adapt_sql' do
    let(:pg_conn)     { double('PGConnection',     adapter_name: 'PostgreSQL') }
    let(:sqlite_conn) { double('SQLiteConnection', adapter_name: 'SQLite') }
    let(:mysql_conn)  { double('MySQLConnection',  adapter_name: 'Mysql2') }

    it 'rewrites ? placeholders to $1, $2, ... on Postgres' do
      sql = "SELECT * FROM patients WHERE name = ? AND balance > ?"
      expect(described_class.adapt_sql(sql, pg_conn))
        .to eql "SELECT * FROM patients WHERE name = $1 AND balance > $2"
    end

    it 'leaves SQL untouched on SQLite' do
      sql = "SELECT * FROM patients WHERE id = ?"
      expect(described_class.adapt_sql(sql, sqlite_conn)).to eql sql
    end

    it 'leaves SQL untouched on MySQL' do
      sql = "SELECT * FROM patients WHERE id = ?"
      expect(described_class.adapt_sql(sql, mysql_conn)).to eql sql
    end

    it 'handles SQL with no placeholders' do
      sql = "SELECT COUNT(*) FROM patients"
      expect(described_class.adapt_sql(sql, pg_conn)).to eql sql
    end

    it 'leaves a literal ? inside a single-quoted string alone' do
      sql = "SELECT * FROM patients WHERE name = 'who?' AND balance > ?"
      expect(described_class.adapt_sql(sql, pg_conn))
        .to eql "SELECT * FROM patients WHERE name = 'who?' AND balance > $1"
    end

    it 'keeps placeholder numbering correct across a quoted ?' do
      sql = "SELECT ? WHERE tag = 'a?b' AND name = ? AND note = '?'"
      expect(described_class.adapt_sql(sql, pg_conn))
        .to eql "SELECT $1 WHERE tag = 'a?b' AND name = $2 AND note = '?'"
    end

    it 'does not break on an escaped quote inside a string' do
      sql = "SELECT * FROM t WHERE label = 'it''s a ?' AND id = ?"
      expect(described_class.adapt_sql(sql, pg_conn))
        .to eql "SELECT * FROM t WHERE label = 'it''s a ?' AND id = $1"
    end

    it 'leaves a literal ? inside a double-quoted identifier alone' do
      sql = 'SELECT "weird?col" FROM t WHERE id = ?'
      expect(described_class.adapt_sql(sql, pg_conn))
        .to eql 'SELECT "weird?col" FROM t WHERE id = $1'
    end
  end

  describe '.coerce_row' do
    let(:oid)        { ::ActiveRecord::ConnectionAdapters::PostgreSQL::OID }
    let(:text)       { ::ActiveRecord::Type::Text.new }
    let(:text_array) { oid::Array.new(text) }

    it 'converts ::Date values to ISO date strings' do
      row = { "id" => 1, "occurred_on" => ::Date.new(2026, 5, 18) }
      expect(described_class.coerce_row(row, {})).to eql({
        "id" => 1,
        "occurred_on" => "2026-05-18",
      })
    end

    it 'converts ::Time values to ISO timestamp strings' do
      row = { "created_at" => ::Time.utc(2026, 5, 18, 12, 30, 45) }
      expect(described_class.coerce_row(row, {})).to eql({
        "created_at" => "2026-05-18T12:30:45.000000Z",
      })
    end

    it 'converts ::DateTime values to ISO timestamp strings' do
      row = { "created_at" => ::DateTime.new(2026, 5, 18, 12, 30, 45) }
      expect(described_class.coerce_row(row, {})).to eql({
        "created_at" => "2026-05-18T12:30:45+00:00",
      })
    end

    it 'converts ::BigDecimal to the exact decimal wire form (mantissa e exponent)' do
      # 0.1750 normalizes to mantissa 175, exponent -3 — no Float rounding
      expect(described_class.coerce_row({ "rate" => BigDecimal("0.1750") }, {}))
        .to eql({ "rate" => "175e-3" })
    end

    it 'raises on a non-finite ::BigDecimal rather than decoding it as 0' do
      expect { described_class.coerce_row({ "x" => BigDecimal("NaN") }, {}) }
        .to raise_error(ArgumentError, /non-finite/)
      expect { described_class.coerce_row({ "x" => BigDecimal("Infinity") }, {}) }
        .to raise_error(ArgumentError, /non-finite/)
    end

    it 'leaves other values untouched' do
      row = { "id" => 1, "name" => "Paul", "balance" => 100, "active" => true, "extra" => nil }
      expect(described_class.coerce_row(row, {})).to eql(row)
    end

    it 'keeps the microseconds of a ::Time' do
      row = { "at" => ::Time.utc(2026, 1, 1, 0, 0, 0, 123_456) }
      expect(described_class.coerce_row(row, {}))
        .to eql({ "at" => "2026-01-01T00:00:00.123456Z" })
    end

    it 'writes a ::Time at an offset as the same moment in UTC' do
      row = { "at" => ::Time.new(2026, 1, 1, 0, 0, 0, "-03:00") }
      expect(described_class.coerce_row(row, {}))
        .to eql({ "at" => "2026-01-01T03:00:00.000000Z" })
    end

    it 'parses an array column into a Ruby Array' do
      row = { "id" => 1, "tags" => "{food,fun}" }
      expect(described_class.coerce_row(row, { "tags" => text_array })).to eql({
        "id" => 1,
        "tags" => ["food", "fun"],
      })
    end

    it 'parses an empty array literal as []' do
      expect(described_class.coerce_row({ "tags" => "{}" }, { "tags" => text_array }))
        .to eql({ "tags" => [] })
    end

    it 'handles quoted elements with embedded commas' do
      expect(described_class.coerce_row({ "tags" => '{"a,b","c d","e"}' }, { "tags" => text_array }))
        .to eql({ "tags" => ["a,b", "c d", "e"] })
    end

    it 'handles escaped quotes and backslashes inside quoted elements' do
      expect(described_class.coerce_row({ "tags" => '{"a\\"b","c\\\\d"}' }, { "tags" => text_array }))
        .to eql({ "tags" => ['a"b', 'c\\d'] })
    end

    it 'decodes NULL elements to nil, and a quoted "NULL" to the word' do
      expect(described_class.coerce_row({ "tags" => '{a,NULL,"NULL"}' }, { "tags" => text_array }))
        .to eql({ "tags" => ["a", nil, "NULL"] })
    end

    it 'reads an array whose lower bound is not 1' do
      expect(described_class.coerce_row({ "tags" => "[0:1]={a,b}" }, { "tags" => text_array }))
        .to eql({ "tags" => ["a", "b"] })
    end

    it 'leaves a text column alone, whatever its value looks like' do
      row = { "a" => "{hello}", "b" => "{}", "c" => "{x,y}" }
      expect(described_class.coerce_row(row, { "a" => text, "b" => text, "c" => text }))
        .to eql(row)
    end

    it 'leaves a jsonb column alone, empty object included' do
      row = { "a" => '{"a":{"b":1}}', "b" => "{}" }
      expect(described_class.coerce_row(row, { "a" => oid::Jsonb.new, "b" => oid::Jsonb.new }))
        .to eql(row)
    end

    it 'leaves a string alone when the adapter reports no types' do
      expect(described_class.coerce_row({ "a" => "{hello}" }, {})).to eql({ "a" => "{hello}" })
    end
  end

  describe '.typed_params' do
    let(:pg_conn)     { double('PGConnection',     adapter_name: 'PostgreSQL') }
    let(:sqlite_conn) { double('SQLiteConnection', adapter_name: 'SQLite') }

    it 'passes scalars through unchanged on Postgres' do
      expect(described_class.typed_params([1, "x", true, nil], pg_conn))
        .to eql [1, "x", true, nil]
    end

    it 'wraps arrays in QueryAttribute with OID::Array on Postgres' do
      out = described_class.typed_params([["food", "fun"]], pg_conn)
      expect(out.first).to be_a(::ActiveRecord::Relation::QueryAttribute)
      expect(out.first.value).to eql ["food", "fun"]
      expect(out.first.type).to be_a(::ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Array)
      expect(out.first.type.subtype).to be_a(::ActiveRecord::Type::String)
    end

    it 'sniffs the element type from the first non-nil entry' do
      out = described_class.typed_params([[1, 2, 3]], pg_conn)
      expect(out.first.type.subtype).to be_a(::ActiveRecord::Type::Integer)
    end

    it 'falls back to text for an empty array' do
      out = described_class.typed_params([[]], pg_conn)
      expect(out.first.type.subtype).to be_a(::ActiveRecord::Type::String)
    end

    it 'leaves params untouched on non-Postgres adapters' do
      expect(described_class.typed_params([["a", "b"]], sqlite_conn))
        .to eql [["a", "b"]]
    end
  end
end
