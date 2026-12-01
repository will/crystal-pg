require "string_pool"

# Remove this monkeypatch when we want to drop support for Crystal < 1.0
# Crystal versions above 1.0 should have this already, added in this pr:
# https://github.com/crystal-lang/crystal/pull/10520
{% unless IO::Sized.has_method?(:read_remaining=) %}
  class IO::Sized
    setter read_remaining
  end
{% end %}

class PG::ResultSet < ::DB::ResultSet
  getter rows_affected
  private getter string_pool : StringPool { StringPool.new }

  def initialize(statement, @fields : Array(PQ::Field)?)
    super(statement)
    @column_index = -1 # The current column
    @end = false       # Did we read all the rows?
    @rows_affected = 0_i64
    @sized_io = Buffer.new(conn.soc, 1, statement.connection.as(PG::Connection))
  end

  protected def conn
    statement.as(Statement).conn
  end

  def move_next : Bool
    return false if @end

    fields = @fields

    # `move_next` might be called before consuming all rows,
    # in that case we need to skip columns
    if fields && @column_index > -1 && @column_index < fields.size
      while @column_index < fields.size
        skip
      end
    end

    unless fields
      @end = true
      frame = conn.expect_frame PQ::Frame::CommandComplete | PQ::Frame::EmptyQueryResponse
      if frame.is_a?(PQ::Frame::CommandComplete)
        @rows_affected = frame.rows_affected
      end

      conn.expect_frame PQ::Frame::ReadyForQuery
      return false
    end

    if conn.read_next_row_start
      # We ignore these (redundant information)
      conn.read_i32 # size
      conn.read_i16 # ncols
      @column_index = 0
      true
    else
      conn.expect_frame PQ::Frame::ReadyForQuery
      @end = true
      false
    end
  rescue e : IO::Error
    raise DB::ConnectionLost.new(statement.connection, cause: e)
  rescue ex
    @end = true
    raise ex
  end

  def column_count : Int32
    @fields.try(&.size) || 0
  end

  def column_name(index : Int32) : String
    field(index).name
  end

  def column_type(index : Int32)
    decoder(index).type
  end

  def next_column_index : Int32
    @column_index
  end

  def read
    read do |io, col_bytesize|
      decoder.decode(io, col_bytesize, oid)
    end
  end

  def read(& : Buffer, Int32, Int32 -> T) : T forall T
    read(T) { |io, bytesize, oid| yield io, bytesize, oid }
  end

  def read(type : T.class, & : Buffer, Int32, Int32 -> T) : T forall T
    col_bytesize = conn.read_i32
    if col_bytesize == -1
      index = next_column_index
      @column_index += 1
      {% if T.nilable? %}
        return nil
      {% else %}
        raise DB::ColumnTypeMismatchError.new(
          context: "#{self.class}#read",
          column_index: index,
          column_name: column_name(index),
          column_type: "Nil",
          expected_type: T.to_s
        )
      {% end %}
    end

    safe_read(col_bytesize) do |io|
      yield io, col_bytesize, oid
    end
  rescue e : IO::Error
    raise DB::ConnectionLost.new(statement.connection, cause: e)
  end

  def read(t : Enum?.class)
    enum_type = without_nil(t)

    read t do |io, bytesize, oid|
      case oid
      when 21 # int2/smallint
        enum_type.from_value IO::ByteFormat::BigEndian.decode Int16, io
      when 23 # int4/integer
        enum_type.from_value IO::ByteFormat::BigEndian.decode Int32, io
      when 20 # int8/bigint
        enum_type.from_value IO::ByteFormat::BigEndian.decode Int64, io
      else # text, bytea, or custom Postgres ENUM type
        # Postgres defaults to 63 bytes as the max ENUM name size, so we use a
        # stack-allocated buffer for those as an optimization. If you've got ENUM
        # names longer than that, we use a heap-allocated buffer, which is slower
        # but still works.
        #
        # See https://www.postgresql.org/docs/current/datatype-enum.html#DATATYPE-ENUM-IMPLEMENTATION-DETAILS
        if bytesize <= 64
          buffer = uninitialized UInt8[64]
          bytes = buffer.to_slice[0, bytesize]
        else
          bytes = Bytes.new(bytesize)
        end

        io.read_fully bytes
        # TODO: Remove the StringPool when we drop support for Crystal < 1.23
        # and just parse the enum from the slice directly.
        # See https://github.com/crystal-lang/crystal/pull/17175
        enum_type.parse string_pool.get(bytes)
      end
    end
  end

  def read(t : Array(T).class) : Array(T) forall T
    read_array(Array(T)) do
      raise PG::RuntimeError.new("unexpected NULL, expecting to read #{t}")
    end
  end

  def read(t : Array(T)?.class) : Array(T)? forall T
    read_array(Array(T)) do
      return nil
    end
  end

  def read(t : String?.class) : String?
    read t do |io, bytesize, oid|
      case decoder = Decoders.from_oid(oid)
      when Decoders::StringDecoder, Decoders::ByteaDecoder
        Decoders::StringDecoder.new.decode(io, bytesize, oid)
      else
        index = next_column_index
        raise DB::ColumnTypeMismatchError.new(
          context: "#{self.class}#read",
          column_index: index,
          column_name: column_name(index),
          column_type: decoder.type.to_s,
          expected_type: t.to_s
        )
      end
    end
  end

  def read(t : JSON::Any.class) : JSON::Any
    value = read(JSON::PullParser)
    JSON::Any.new(value)
  end

  def read(t : JSON::Any?.class) : JSON::Any?
    value = read(JSON::PullParser?)
    JSON::Any.new(value) if value
  end

  private def read_array(t : T.class, &) : T forall T
    col_bytesize = conn.read_i32
    if col_bytesize == -1
      @column_index += 1
      yield
    end

    safe_read(col_bytesize) do |io|
      Decoders.decode_array(io, col_bytesize, T)
    end
  rescue e : IO::Error
    raise DB::ConnectionLost.new(statement.connection, cause: e)
  end

  private def safe_read(col_bytesize, &)
    @sized_io.read_remaining = col_bytesize.to_u64

    begin
      yield @sized_io
    ensure
      # An exception might happen while decoding the value:
      # 1. Make sure to skip the column bytes
      # 2. Make sure to increment the column index
      conn.soc.skip(@sized_io.read_remaining) if @sized_io.read_remaining > 0
      @column_index += 1
    end
  end

  private def field(index = @column_index)
    @fields.not_nil![index]
  end

  private def decoder(index = @column_index)
    Decoders.from_oid(oid(index))
  end

  private def oid(index = @column_index)
    field(index).type_oid
  end

  private def skip
    col_size = conn.read_i32
    conn.skip_bytes(col_size) if col_size != -1
    @column_index += 1
  rescue e : IO::Error
    raise DB::ConnectionLost.new(statement.connection, cause: e)
  end

  private def without_nil(t : T?.class) forall T
    T
  end

  protected def do_close
    # Nothing to do if all the rows were consumed
    return if @end

    # Check if we didn't advance to the first row
    if @column_index == -1
      return unless move_next
    end

    fields = @fields

    loop do
      # Skip remaining columns
      while fields && @column_index < fields.size
        skip
      end

      break unless move_next
    end
  rescue DB::ConnectionLost
    # if the connection is lost there is nothing to be
    # done since the result set is no longer needed
  ensure
    # Release the connection only after the remaining rows were skipped,
    # otherwise another fiber could check it out and read them
    super
  end

  private class Buffer < IO::Sized
    getter connection : PG::Connection

    def initialize(io, read_size, @connection)
      super io, read_size
    end
  end
end
