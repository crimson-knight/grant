# The files, folders and pipes this process has open, for specs that expect a
# close to leave none behind. Crystal's runtime opens a semaphore of its own
# now and then on macOS; `fstat` refuses it, so it does not count.
module OpenFiles
  # Windows has no list of them: always 0 there.
  def self.count : Int32
    {% if flag?(:win32) %}
      0
    {% else %}
      status = uninitialized LibC::Stat
      Dir.children("/dev/fd").count { |descriptor| LibC.fstat(descriptor.to_i, pointerof(status)) == 0 }
    {% end %}
  end
end
