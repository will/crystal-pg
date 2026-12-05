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

  it "can read enums" do
    type = "temp_type_pg_shard_#{Random::Secure.hex}"
    PG_DB.exec "CREATE TYPE #{type} AS ENUM ('open', 'closed')"

    begin
      PG_DB.query_each "SELECT 'open'::#{type} AS open, 'closed'::#{type} AS closed, 0 AS number, null::#{type} AS missing" do |rs|
        rs.read(ResultSetSpec::Status).open?.should be_true
        rs.read(ResultSetSpec::Status?).try(&.closed?).should be_true
        rs.read(ResultSetSpec::Status).open?.should be_true # returned as an int
        rs.read(ResultSetSpec::Status?).should be_nil
      end
    ensure
      PG_DB.exec "DROP TYPE IF EXISTS #{type}"
    end
  end

  it "can read arrays of enums from Postgres enums, strings, ints, and nulls" do
    type = "temp_type_pg_shard_#{Random::Secure.hex}"
    PG_DB.exec "CREATE TYPE #{type} AS ENUM ('open', 'closed')"

    begin
      PG_DB.query_each <<-SQL do |rs|
        SELECT
          '{open,closed}'::#{type}[] AS statuses,
          '{closed,NULL}'::#{type}[] AS with_null,
          array[1, 0] AS numbers,
          array['closed', 'open'] AS strings,
          '{}'::#{type}[] AS empty,
          array[
            array['open'],
            array['closed']
          ]::#{type}[] AS nested,
          null::#{type}[] AS missing,
          '{NULL}'::#{type}[] AS unexpected_null
        SQL
        #  '{open,closed}'
        statuses = rs.read(Array(ResultSetSpec::Status))
        # Making sure we're not getting back an array containing nilable types
        statuses.should be_a Array(ResultSetSpec::Status)
        typeof(statuses).should eq Array(ResultSetSpec::Status)
        statuses.should eq [ResultSetSpec::Status::Open, ResultSetSpec::Status::Closed]
        # '{closed,NULL}'
        rs.read(Array(ResultSetSpec::Status?)).should eq [ResultSetSpec::Status::Closed, nil]
        # array[1, 0]
        rs.read(Array(ResultSetSpec::Status)).should eq [ResultSetSpec::Status::Closed, ResultSetSpec::Status::Open]
        # array['closed', 'open']
        rs.read(Array(ResultSetSpec::Status)).should eq [ResultSetSpec::Status::Closed, ResultSetSpec::Status::Open]
        # '{}'
        rs.read(Array(ResultSetSpec::Status)).should eq [] of ResultSetSpec::Status
        # array[array['open'],array['closed']]
        rs.read(Array(Array(ResultSetSpec::Status))).should eq [
          [ResultSetSpec::Status::Open],
          [ResultSetSpec::Status::Closed],
        ]
        # null
        rs.read(Array(ResultSetSpec::Status)?).should be_nil

        # '{NULL}'
        expect_raises PG::RuntimeError, /unexpected NULL/ do
          rs.read(Array(ResultSetSpec::Status))
        end
      end
    ensure
      PG_DB.exec "DROP TYPE IF EXISTS #{type}"
    end
  end

  it "can decode Postgres enum arrays into Crystal @[Flags] enums" do
    type = "temp_type_pg_shard_#{Random::Secure.hex}"
    array_type = "#{type}[]"
    PG_DB.exec <<-SQL
      CREATE TYPE #{type} AS ENUM (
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

    begin
      check_flags_enum "'{read,create}'", array_type, ResultSetSpec::Permissions[Read, Create]
      check_flags_enum "'{read,update}'", array_type, ResultSetSpec::Permissions[Read, Update]
      check_flags_enum "'{read,create,update}'", array_type, ResultSetSpec::Permissions[Read, Create, Update]
      check_flags_enum "'{read,create,update,delete,watch,scale,list,really_long_enum_member_name_to_test_larger_buffers}'", array_type, ResultSetSpec::Permissions::All
      check_flags_enum "'{}'", array_type, ResultSetSpec::Permissions::None
      check_flags_enum "NULL", array_type, ResultSetSpec::Permissions::None
    ensure
      PG_DB.exec "DROP TYPE IF EXISTS #{type}"
    end
  end

  it "can decode single Postgres enum values into Crystal @[Flags] enums" do
    type = "temp_type_pg_shard_#{Random::Secure.hex}"
    PG_DB.exec <<-SQL
      CREATE TYPE #{type} AS ENUM (
        'read',
        'create',
        'update',
        'delete',
        'watch',
        'scale',
        'list'
      )
      SQL

    begin
      check_flags_enum "'read'", type, ResultSetSpec::Permissions::Read
      check_flags_enum "null", type, ResultSetSpec::Permissions::None
    ensure
      PG_DB.exec "DROP TYPE IF EXISTS #{type}"
    end
  end
end

private def read_i32(io : IO) : Int32
  io.read_bytes Int32, IO::ByteFormat::BigEndian
end

private def check_flags_enum(literal : String, type : String, value : ResultSetSpec::Permissions)
  PG_DB.query_each "SELECT #{literal}::#{type}" do |rs|
    result = rs.read typeof(value)
    result.should eq value
  end
end
