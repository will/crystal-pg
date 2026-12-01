require "../spec_helper"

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
end

private def read_i32(io : IO) : Int32
  io.read_bytes Int32, IO::ByteFormat::BigEndian
end
