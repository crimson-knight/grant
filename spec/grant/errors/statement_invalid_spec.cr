require "../../spec_helper"

private def with_bind_capture(enabled : Bool, &)
  previous = Grant.settings.capture_statement_bind_values?
  Grant.settings.capture_statement_bind_values = enabled
  begin
    yield
  ensure
    Grant.settings.capture_statement_bind_values = previous
  end
end

describe Grant::StatementInvalid do
  describe "carried statement" do
    it "keeps the sql and one redacted entry per bind by default" do
      error = Grant::StatementInvalid.new("boom", "SELECT * FROM users WHERE ssn = ? AND id = ?", ["123-45-6789", 7])

      error.message.should eq("boom")
      error.sql.should eq("SELECT * FROM users WHERE ssn = ? AND id = ?")
      error.binds.should eq(["[FILTERED]", "[FILTERED]"])
      error.binds.join.should_not contain("123-45-6789")
    end

    it "defaults to no sql and no binds" do
      error = Grant::StatementInvalid.new("boom")
      error.sql.should be_nil
      error.binds.should be_empty
    end

    it "keeps the driver error as the cause" do
      driver_error = DB::Error.new("driver")
      Grant::StatementInvalid.new("boom", cause: driver_error).cause.should be(driver_error)
    end

    it "keeps truncated bind values when capture is enabled" do
      with_bind_capture(true) do
        error = Grant::StatementInvalid.new("boom", "SELECT ?", ["short", 42, nil])
        error.binds.should eq(["short", "42", ""])
      end
    end
  end

  describe "bounds on retained binds" do
    it "truncates each captured value" do
      with_bind_capture(true) do
        error = Grant::StatementInvalid.new("boom", "SELECT ?", ["x" * 1_000_000])
        error.binds.first.size.should eq(Grant::StatementInvalid::MAX_BIND_LENGTH + 3)
        error.binds.first.should end_with("...")
      end
    end

    it "caps how many binds are kept" do
      binds = Array.new(500) { |i| i }
      Grant::StatementInvalid.new("boom", "SELECT 1", binds).binds.size.should eq(Grant::StatementInvalid::MAX_BINDS)
      with_bind_capture(true) do
        Grant::StatementInvalid.new("boom", "SELECT 1", binds).binds.size.should eq(Grant::StatementInvalid::MAX_BINDS)
      end
    end

    it "never retains the original values" do
      payload = "x" * 1_000_000
      error = Grant::StatementInvalid.new("boom", "SELECT ?", [payload])
      error.binds.first.should eq("[FILTERED]")
    end
  end

  describe ".describe_binds" do
    it "keeps three captured binds as text, in order" do
      with_bind_capture(true) do
        Grant::StatementInvalid.describe_binds(["a", 2, nil]).should eq(["a", "2", ""])
      end
    end

    context "at the boundary: 0 and 20 binds, 0 and 64 characters" do
      it "keeps no entries for no binds and for an empty bind list, captured or not" do
        Grant::StatementInvalid.describe_binds(nil).should be_empty
        Grant::StatementInvalid.describe_binds([] of Int32).should be_empty
        with_bind_capture(true) do
          Grant::StatementInvalid.describe_binds(nil).should be_empty
          Grant::StatementInvalid.describe_binds([] of Int32).should be_empty
        end
      end

      it "keeps an empty captured value as an empty entry" do
        with_bind_capture(true) do
          Grant::StatementInvalid.describe_binds([""]).should eq([""])
        end
      end

      it "keeps exactly MAX_BINDS (20) binds, redacted or captured" do
        Grant::StatementInvalid::MAX_BINDS.should eq(20)
        at_edge = Array.new(Grant::StatementInvalid::MAX_BINDS) { |index| index }
        Grant::StatementInvalid.describe_binds(at_edge).should eq(Array.new(20, "[FILTERED]"))
        with_bind_capture(true) do
          Grant::StatementInvalid.describe_binds(at_edge).should eq(at_edge.map(&.to_s))
        end
      end

      it "keeps a value of exactly MAX_BIND_LENGTH (64) characters whole, counting characters rather than bytes" do
        Grant::StatementInvalid::MAX_BIND_LENGTH.should eq(64)
        ascii = "x" * Grant::StatementInvalid::MAX_BIND_LENGTH
        accented = "é" * Grant::StatementInvalid::MAX_BIND_LENGTH
        accented.bytesize.should eq(128)
        with_bind_capture(true) do
          Grant::StatementInvalid.describe_binds([ascii, accented]).should eq([ascii, accented])
        end
      end
    end

    context "just past the boundary: 21 binds and 65 characters" do
      it "drops the 21st bind, redacted or captured" do
        one_past = Array.new(Grant::StatementInvalid::MAX_BINDS + 1) { |index| index }
        Grant::StatementInvalid.describe_binds(one_past).should eq(Array.new(20, "[FILTERED]"))
        with_bind_capture(true) do
          kept = Grant::StatementInvalid.describe_binds(one_past)
          kept.size.should eq(20)
          kept.last.should eq("19")
          kept.should_not contain("20")
        end
      end

      it "cuts a 65-character value to its first 64 characters and an ellipsis, counting characters" do
        with_bind_capture(true) do
          kept = Grant::StatementInvalid.describe_binds(["x" * 65, "é" * 65])
          kept.should eq(["#{"x" * 64}...", "#{"é" * 64}..."])
          kept.should_not contain("x" * 65)
        end
      end

      it "cuts 65 bytes of invalid UTF-8 and 65 NUL characters the same way, without raising" do
        invalid = String.new(Bytes.new(65, 0xff_u8))
        invalid.valid_encoding?.should be_false
        nul = "\0" * 65
        with_bind_capture(true) do
          kept = Grant::StatementInvalid.describe_binds([invalid, nul])
          kept.size.should eq(2)
          kept[0].bytesize.should eq(67)
          kept[0].to_slice[0, 64].should eq(Bytes.new(64, 0xff_u8))
          kept[0].ends_with?("...").should be_true
          kept[1].should eq("#{"\0" * 64}...")
        end
      end
    end
  end

  describe "raised by an adapter" do
    it "reports the failing sql and redacted binds" do
      adapter = Parent.adapter
      secret = "sekrit-value"

      error = expect_raises(Grant::StatementInvalid) do
        adapter.exists?("g01_missing_table", "name = ?", [secret] of Grant::Columns::Type)
      end

      error.sql.to_s.should contain("g01_missing_table")
      error.sql.to_s.should start_with("SELECT EXISTS(")
      error.binds.should eq(["[FILTERED]"])
      error.message.to_s.should_not contain(secret) if adapter.postgres?
      error.cause.should_not be_nil
    end

    it "reports the failing sql from a write" do
      adapter = Parent.adapter

      error = expect_raises(Grant::StatementInvalid) do
        adapter.insert("g01_missing_table", ["name"], ["value"] of Grant::Columns::Type, lastval: nil)
      end

      error.sql.to_s.should contain("INSERT INTO")
      error.sql.to_s.should contain("g01_missing_table")
      error.binds.size.should eq(1)
    end

    it "includes captured values only when capture is enabled" do
      adapter = Parent.adapter

      with_bind_capture(true) do
        error = expect_raises(Grant::StatementInvalid) do
          adapter.exists?("g01_missing_table", "name = ?", ["visible"] of Grant::Columns::Type)
        end
        error.binds.should eq(["visible"])
      end
    end

    it "reports the statement that failed when the caller did not pass one" do
      error = expect_raises(Grant::StatementInvalid) do
        Parent.adapter.open(&.exec("SELECT * FROM g01_missing_table"))
      end
      error.sql.should eq "SELECT * FROM g01_missing_table"
    end

    it "prefers the statement the caller passed" do
      error = expect_raises(Grant::StatementInvalid) do
        Parent.adapter.open("labelled statement") { |db| db.exec "SELECT * FROM g01_missing_table" }
      end
      error.sql.should eq "labelled statement"
    end
  end
end
