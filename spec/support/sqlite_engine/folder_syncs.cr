require "../../../src/grant/sqlite_engine"

{% unless flag?(:win32) %}
  # Sees every folder sync the engine makes through `FolderSync`, and can make a
  # file's or a folder's sync fail. It records only while `.record` runs its
  # block; outside one, every call goes to the system as before.
  module SQLiteEngineFolderSyncs
    class Recorder
      # "open FOLDER", "refused FOLDER" (the system gave no descriptor) and
      # "sync FOLDER", in the order they happened.
      getter list_of_calls = [] of String
      # Whether a folder's sync fails.
      property? folder_sync_fails = false
      # A path ending with this fails its file sync.
      property failing_file_suffix : String? = nil
      getter folder_of_descriptor = {} of Int32 => String

      def record_call(call : String) : Nil
        @list_of_calls << call
      end

      # How often the folder *folder* was synced.
      def count_of_syncs(folder : String) : UInt32
        @list_of_calls.count("sync #{folder}").to_u32
      end
    end

    class_property recorder : Recorder? = nil

    def self.record(& : Recorder ->) : Nil
      recorder = Recorder.new
      self.recorder = recorder
      yield recorder
    ensure
      self.recorder = nil
    end

    # Whether *descriptor* is the folder at *folder* (same device and inode).
    def self.folder?(descriptor : Int32, folder : String) : Bool
      return false if LibC.fstat(descriptor, out opened) != 0
      return false if LibC.stat(folder, out there) != 0
      opened.st_dev == there.st_dev && opened.st_ino == there.st_ino
    end
  end

  module Grant::SQLiteEngine::FolderSync
    def self.open(folder : String) : Int32
      descriptor = previous_def
      if recorder = SQLiteEngineFolderSyncs.recorder
        recorder.folder_of_descriptor[descriptor] = folder if descriptor >= 0
        recorder.record_call(descriptor < 0 ? "refused #{folder}" : "open #{folder}")
      end
      descriptor
    end

    def self.sync(descriptor : Int32) : Int32
      recorder = SQLiteEngineFolderSyncs.recorder
      return previous_def unless recorder
      folder = recorder.folder_of_descriptor[descriptor]
      name = SQLiteEngineFolderSyncs.folder?(descriptor, folder) ? folder : "another file than #{folder}"
      recorder.record_call("sync #{name}")
      recorder.folder_sync_fails? ? -1 : previous_def
    end
  end

  module Grant::SQLiteEngine::PositionedIO
    def self.sync(descriptor : Int32, mode : SyncMode, path : String) : Nil
      suffix = SQLiteEngineFolderSyncs.recorder.try(&.failing_file_suffix)
      raise IO::Error.new("Error syncing #{path}") if suffix && path.ends_with?(suffix)
      previous_def
    end
  end
{% end %}
