require "../../../src/grant/sqlite_engine"

# A wal-index that hands every call to another one. A spec overrides the
# calls it wants to see.
class WrappedMemory < Grant::SQLiteEngine::SharedMemory
  def initialize(@memory : Grant::SQLiteEngine::SharedMemory)
  end

  def map_region(index : Int32, grow : Bool) : Bool
    @memory.map_region(index, grow)
  end

  def mapped_region_count : Int32
    @memory.mapped_region_count
  end

  def region_address(index : Int32) : UInt8*
    @memory.region_address(index)
  end

  def read_u32(offset : Int32) : UInt32
    @memory.read_u32(offset)
  end

  def write_u32(offset : Int32, value : UInt32) : Nil
    @memory.write_u32(offset, value)
  end

  def read_u16(offset : Int32) : UInt16
    @memory.read_u16(offset)
  end

  def write_u16(offset : Int32, value : UInt16) : Nil
    @memory.write_u16(offset, value)
  end

  def read_into(offset : Int32, buffer : Bytes) : Nil
    @memory.read_into(offset, buffer)
  end

  def write_bytes(offset : Int32, bytes : Bytes) : Nil
    @memory.write_bytes(offset, bytes)
  end

  def zero(offset : Int32, count : Int32) : Nil
    @memory.zero(offset, count)
  end

  def lock_shared(slot : Int32) : Bool
    @memory.lock_shared(slot)
  end

  def lock_exclusive(slot : Int32, count : Int32 = 1) : Bool
    @memory.lock_exclusive(slot, count)
  end

  def unlock(slot : Int32, count : Int32 = 1) : Nil
    @memory.unlock(slot, count)
  end

  def shared_elsewhere? : Bool
    @memory.shared_elsewhere?
  end

  def close(delete : Bool) : Nil
    @memory.close(delete)
  end
end
