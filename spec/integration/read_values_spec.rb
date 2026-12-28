require 'spec_helper'

require 'jade'
require 'jade/module_loader'
require 'jade-sql'
require 'jade-sql/runtime'

module Jade
  describe 'values read back from Postgres', :integration do
    include_context 'with test compiler'
    include_context 'with database'

    let(:source) do
      <<~JADE
module App exposing (many_raw, one_raw, projected, stamp_text, tz_millis)

import Clock
import Sql exposing (
  Col(..),
  Expr,
  NoJoins,
  Pk,
  SqlError,
  Table,
  column,
  fetch_many_raw,
  fetch_one_raw,
  no_joins,
  pk,
  table,
)
import Sql.Query exposing (Select, fetch_many, field, from, select)
import Encode


#{jade_table(
  'patients',
  { id: 'Int', name: 'String', tags: 'List(String)', created_at: 'Clock.Instant' },
  pk: 'patients_pk',
)}


def patients_pk -> Pk(PatientsCols, Int)
  pk("pkey", ["id"], (v) -> { [Encode.encode(v)] })
end


struct Row = {
  name: String,
  tags: List(String),
  created_at: Clock.Instant
}


struct Read = {
  name: String,
  tags: List(String),
  millis: Int
}


struct Stamp = { at: Clock.Instant }


struct Text = { at: String }


def since_epoch(i: Clock.Instant) -> Int
  Clock.epoch
    |> Clock.diff(i)
    |> Clock.in_millis
end


def stamp_millis(s: Stamp) -> Int
  since_epoch(s.at)
end


def read(row: Row) -> Read
  Read(row.name, row.tags, since_epoch(row.created_at))
end


def one_raw -> Task(Read, SqlError)
  fetch_one_raw(("SELECT name, tags, created_at FROM patients", []))
    |> Task.map(read)
end


def many_raw -> Task(List(Read), SqlError)
  fetch_many_raw(("SELECT name, tags, created_at FROM patients", []))
    |> Task.map((rows) -> { List.map(rows, read) })
end


def projected_q -> Select(Row)
  p <- from(patients)

  select(Row(_, _, _))
    |> field(p.name)
    |> field(p.tags)
    |> field(p.created_at)
end


def projected -> Task(List(Read), SqlError)
  projected_q
    |> fetch_many
    |> Task.map((rows) -> { List.map(rows, read) })
end


def tz_millis -> Task(Int, SqlError)
  fetch_one_raw(
    ("SELECT created_at AT TIME ZONE 'UTC' AS at FROM patients", []),
  )
    |> Task.map(stamp_millis)
end


def stamp_text -> Task(Text, SqlError)
  fetch_one_raw(("SELECT created_at AS at FROM patients", []))
end
      JADE
    end

    before do
      test_compiler.require('app', source)
      conn.execute(<<~SQL)
        INSERT INTO patients (name, tags, created_at)
        VALUES ('{hello}', '{vip,"a,b"}', '2026-01-01 00:00:00.123456')
      SQL
    end

    def conn = JadeSql::TestDb.connection

    let(:millis) { ::Time.utc(2026, 1, 1).to_i * 1000 + 123 }
    let(:read) { { 'name' => '{hello}', 'tags' => ['vip', 'a,b'], 'millis' => millis } }

    it 'reads a braced text, an array and a fraction through port_execute_one' do
      expect(App.one_raw).to eql ['ok', read]
    end

    it 'reads a braced text, an array and a fraction through port_execute_many' do
      expect(App.many_raw).to eql ['ok', [read]]
    end

    it 'reads a braced text, an array and a fraction through port_execute_rows' do
      expect(App.projected).to eql ['ok', [read]]
    end

    it 'reads a timestamptz as an Instant' do
      expect(App.tz_millis).to eql ['ok', millis]
    end

    it 'gives a String field the microseconds Postgres holds' do
      expect(App.stamp_text).to eql ['ok', { 'at' => '2026-01-01T00:00:00.123456Z' }]
    end

    describe 'the type each column reports' do
      def coerced(sql)
        conn
          .exec_query("SELECT #{sql} AS x")
          .then { JadeSql::Runtime.coerce_row(it.to_a.first, it.column_types)['x'] }
      end

      it 'reads arrays, computed ones included' do
        expect(coerced("ARRAY['a', 'b']")).to eql %w[a b]
        expect(coerced('(SELECT array_agg(n::text) FROM generate_series(1, 2) n)')).to eql %w[1 2]
        expect(coerced("'{00000000-0000-0000-0000-000000000001}'::uuid[]"))
          .to eql ['00000000-0000-0000-0000-000000000001']
      end

      it 'leaves json, jsonb and text as they came' do
        expect(coerced("'{}'::jsonb")).to eql '{}'
        expect(coerced("'{\"a\": 1}'::jsonb")).to eql '{"a": 1}'
        expect(coerced("'{\"a\":1}'::json")).to eql '{"a":1}'
        expect(coerced("'{}'::text")).to eql '{}'
      end
    end
  end
end
