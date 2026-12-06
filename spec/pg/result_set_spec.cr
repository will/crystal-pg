require "../spec_helper"

module ResultSetSpec
  enum Status
    Open   = 0
    Closed = 1
  end

  @[Flags]
  enum Permissions
    Read                                        =  0x1
    Create                                      =  0x2
    Update                                      =  0x4
    Delete                                      =  0x8
    Watch                                       = 0x10
    Scale                                       = 0x20
    List                                        = 0x40
    ReallyLongEnumMemberNameToTestLargerBuffers = 0x80
  end
end

describe PG::ResultSet do
  it "reads values by executing a block" do
    PG_DB.query_each "SELECT 42 AS answer, NULL::int4 AS oops, 'foo' AS foo, null::text AS bar" do |rs|
      rs.read { |io| read_i32 io }.should eq 42
      rs.read { |io, bytesize| read_i32 io if bytesize >= 0 }.should eq nil
      rs.read { |io, bytesize| io.read_string bytesize }.should eq "foo"
      rs.read { |io, bytesize| io.read_string bytesize if bytesize >= 0 }.should eq nil
    end
  end

  it "reads values with an explicit type by executing a block" do
    PG_DB.query_each "SELECT 42 AS answer, NULL::int4 AS oops, 'foo' AS foo, null::text AS bar" do |rs|
      rs.read(Int32) { |io| read_i32 io }.should eq 42
      rs.read(Int32?) { |io, bytesize| read_i32 io }.should eq nil
      rs.read(String) { |io, bytesize| io.read_string bytesize }.should eq "foo"
      rs.read(String?) { |io, bytesize| io.read_string bytesize }.should eq nil
    end
  end

  it "raises if the value is unexpectedly NULL" do
    PG_DB.query_each "SELECT 69 AS nice, NULL::int4 AS oops, 'foo' AS foo, null::text AS bar" do |rs|
      rs.read { |io| read_i32 io }.should eq 69

      expect_raises DB::ColumnTypeMismatchError, /column oops returned a Nil but a Int32 was expected/ do
        rs.read { |io| read_i32 io }
      end

      rs.read(String, &.gets_to_end).should eq "foo"

      expect_raises DB::ColumnTypeMismatchError, /column bar returned a Nil but a String was expected/ do
        rs.read String, &.gets_to_end
      end
    end
  end

  describe "reading Postgres enums" do
    status = "temp_type_pg_shard_#{Random::Secure.hex}"
    before_all { PG_DB.exec "CREATE TYPE #{status} AS ENUM ('open', 'closed')" }
    after_all { PG_DB.exec "DROP TYPE IF EXISTS #{status}" }

    check_enum "'open'", status, :open
    check_enum "'closed'", status, :closed, as: ResultSetSpec::Status?
    check_enum "0", "int4", :open
    check_enum "null", status, nil, as: ResultSetSpec::Status?
  end

  describe "reading arrays of Crystal enums from Postgres enums, strings, ints, and nulls" do
    status = "temp_type_pg_shard_#{Random::Secure.hex}"
    status_array = "#{status}[]"
    before_all { PG_DB.exec "CREATE TYPE #{status} AS ENUM ('open', 'closed')" }
    after_all { PG_DB.exec "DROP TYPE IF EXISTS #{status}" }

    check_enum "'{open,closed}'", status_array, statuses(:open, :closed)
    check_enum "'{closed,NULL}'", status_array, statuses(:closed, nil)
    check_enum "'{1,0}'", "int4[]", statuses(:closed, :open)
    check_enum "'{open,closed}'", "text[]", statuses(:open, :closed)
    check_enum "'{}'", status_array, statuses
    check_enum "array[array['open'],array['closed']]", status_array, [
      statuses(:open),
      statuses(:closed),
    ]
    check_enum "null", status_array, nil, as: Array(ResultSetSpec::Status)?

    it "raises an error on NULL when expecting an enum array" do
      expect_raises PG::RuntimeError, /unexpected NULL/ do
        PG_DB.query_one "SELECT '{NULL}'::#{status_array}",
          as: Array(ResultSetSpec::Status)
      end
    end
  end

  describe "decoding Postgres enum arrays into Crystal @[Flags] enums" do
    permissions = "temp_type_pg_shard_#{Random::Secure.hex}"
    permissions_array = "#{permissions}[]"
    before_all do
      PG_DB.exec <<-SQL
        CREATE TYPE #{permissions} AS ENUM (
          'read',
          'create',
          'update',
          'delete',
          'watch',
          'scale',
          'list',
          -- 51 bytes for this one pushes us past 64 bytes when multiple are in
          -- the array. Unfortunately, we can't push past 64 for a *single* member
          -- because that requires a custom-compiled Postgres DB.
          'really_long_enum_member_name_to_test_larger_buffers'
        )
        SQL
    end
    after_all do
      PG_DB.exec "DROP TYPE IF EXISTS #{permissions}"
    end

    check_enum "'{read}'", permissions_array, :read
    check_enum "'{read,update}'", permissions_array, ResultSetSpec::Permissions[Read, Update]
    check_enum "'{read,create,update}'", permissions_array, ResultSetSpec::Permissions[Read, Create, Update]
    check_enum "'{read,create,update,delete,watch,scale,list,really_long_enum_member_name_to_test_larger_buffers}'", permissions_array, :all
    check_enum "'{}'", permissions_array, :none
    check_enum "NULL", permissions_array, :none
    check_enum "NULL", permissions_array, nil, as: ResultSetSpec::Permissions?

    check_enum "'read'", permissions, :read
    check_enum "null", permissions, :none
    check_enum "null", permissions, nil, as: ResultSetSpec::Permissions?
  end
end

private def read_i32(io : IO) : Int32
  io.read_bytes Int32, IO::ByteFormat::BigEndian
end

private alias EnumExampleValues = Union(
  ResultSetSpec::Permissions,
  ResultSetSpec::Status,
  Array(ResultSetSpec::Status?),
  Array(Array(ResultSetSpec::Status?)),
  Nil,
)

private def check_enum(
  literal : String,
  type : String,
  value : EnumExampleValues,
  as crystal_type : EnumExampleValues.class = typeof(value),
  file = __FILE__,
  line = __LINE__,
)
  it "reads `#{literal}::#{type}` as #{value.inspect}", file: file, line: line do
    PG_DB.query_each "SELECT #{literal}::#{type}" do |rs|
      result = rs.read crystal_type
      result.should eq value
      typeof(result).should eq crystal_type
    end
  end
end

private def statuses
  [] of ResultSetSpec::Status
end

private def statuses(*statuses : ResultSetSpec::Status?)
  statuses.to_a
end
