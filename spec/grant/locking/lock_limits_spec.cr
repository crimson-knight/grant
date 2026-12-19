require "../../spec_helper"

class VersionedMemo < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table versioned_memos
  include Grant::Locking::Optimistic
  column id : Int64, primary: true
  column body : String
  timestamps
end

private def build_memo(version : Int32 = 0) : VersionedMemo
  VersionedMemo.create!(body: "first", lock_version: version)
end

private def conflict_once(retries : Int32) : UInt8
  memo = build_memo
  attempts = 0_u8
  memo.with_optimistic_retry(retries) do
    attempts += 1
    if attempts == 1
      VersionedMemo.where(id: memo.id!).update_all(lock_version: 1)
    end
    memo.body = "second"
    memo.save!
  end
  attempts
end

describe Grant::Locking::Optimistic do
  before_all { VersionedMemo.migrator.drop_and_create }
  before_each { VersionedMemo.clear }

  describe "#with_optimistic_retry" do
    it "reloads a stale row and succeeds on the last allowed attempt" do
      conflict_once(1).should eq(2_u8)
      VersionedMemo.all.first!.lock_version.should eq(2)
    end

    context "at the boundary: zero or Int32::MAX retries" do
      it "allows the initial write at zero and recovers after one conflict at maximum" do
        memo = build_memo
        memo.with_optimistic_retry(0) do
          memo.body = "second"
          memo.save!
        end
        memo.lock_version.should eq(1)
        conflict_once(Int32::MAX).should eq(2_u8)
      end

      it "increments from Int32::MIN and into the last representable version" do
        first = build_memo(Int32::MIN)
        first.body = "second"
        first.save!
        first.lock_version.should eq(Int32::MIN + 1)
        last = build_memo(Int32::MAX - 1)
        last.touch
        VersionedMemo.find!(last.id!).lock_version.should eq(Int32::MAX)
      end
    end

    context "just past the boundary: one more conflict or version increment" do
      it "rethrows the first conflict with zero or negative retries" do
        [0, -1, Int32::MIN].each do |retries|
          expect_raises(Grant::Locking::Optimistic::StaleObjectError, /\AAttempted to update a stale VersionedMemo \(id: \d+\)\z/) { conflict_once(retries) }
        end
      end

      it "refuses a touch past Int32::MAX before changing the row" do
        memo = build_memo(Int32::MAX)
        expect_raises(OverflowError, /\AArithmetic overflow\z/) { memo.touch }
        VersionedMemo.find!(memo.id!).lock_version.should eq(Int32::MAX)
        memo.body = "second"
        memo.save.should be_false
        VersionedMemo.find!(memo.id!).body.should eq("first")
      end
    end
  end
end

describe Grant::Locking do
  describe "#clause" do
    it "keeps the punctuation of a qualified table list" do
      Grant::Locking.clause("FOR UPDATE OF a.b, t_1").sql.should eq("FOR UPDATE OF a.b, t_1")
    end

    context "at the boundary: one ASCII letter" do
      it "accepts each end of the upper and lower case alphabets" do
        Grant::Locking.clause("A").sql.should eq("A")
        Grant::Locking.clause("Z").sql.should eq("Z")
        Grant::Locking.clause("a").sql.should eq("a")
        Grant::Locking.clause("z").sql.should eq("z")
      end
    end

    context "just past the boundary: empty, nonletter start or invalid suffix" do
      it "requires a leading letter and an allowed tail" do
        expect_raises(ArgumentError, /\AInvalid lock clause "": only letters, digits, spaces, underscores, dots and commas are allowed\z/) { Grant::Locking.clause("") }
        expect_raises(ArgumentError, /\AInvalid lock clause "_": only letters, digits, spaces, underscores, dots and commas are allowed\z/) { Grant::Locking.clause("_") }
        expect_raises(ArgumentError, /\AInvalid lock clause "A;": only letters, digits, spaces, underscores, dots and commas are allowed\z/) { Grant::Locking.clause("A;") }
      end
    end
  end
end

describe Grant::AdvisoryLock do
  describe "#with_advisory_lock" do
    it "allows an empty key and reentry by the same fiber" do
      Grant.with_advisory_lock("", Review.adapter) do
        Grant.with_advisory_lock("", Review.adapter, Time::Span.zero) { 7 }.should eq(7)
      end
    end

    context "at the boundary: one immediate attempt and a 64-byte prefixed key" do
      it "tries even if the deadline has already arrived" do
        Grant.with_advisory_lock("ready", Review.adapter, Time::Span.zero) { true }.should be_true
        Grant.with_advisory_lock("ready", Review.adapter, -1.nanosecond) { true }.should be_true
      end

      it "retains 58 bytes after the six-byte prefix" do
        Grant::AdvisoryLock.mysql_name("").should eq("grant:")
        Grant::AdvisoryLock.mysql_name("a" * 58).should eq("grant:" + "a" * 58)
      end
    end

    context "just past the boundary: one busy attempt or one extra byte" do
      it "reports the busy key at zero and releases it after the holder exits" do
        ready = Channel(Nil).new
        release = Channel(Nil).new
        done = Channel(Nil).new
        spawn(name: "hold advisory lock for timeout example") do
          Grant.with_advisory_lock("busy", Review.adapter) do
            ready.send(nil)
            release.receive
          end
          done.send(nil)
        end
        ready.receive
        begin
          expect_raises(Grant::AdvisoryLockTimeout, /\ACould not take advisory lock "busy" within 00:00:00; another process holds it\z/) do
            Grant.with_advisory_lock("busy", Review.adapter, Time::Span.zero) { true }
          end
        ensure
          release.send(nil)
          done.receive
        end
        Grant.with_advisory_lock("busy", Review.adapter, Time::Span.zero) { true }.should be_true
      end

      it "shortens 59 bytes, including a two-byte final character" do
        Grant::AdvisoryLock.mysql_name("a" * 59).should match(/\Agrant:[0-9a-f]{32}\z/)
        Grant::AdvisoryLock.mysql_name("a" * 57 + "é").should match(/\Agrant:[0-9a-f]{32}\z/)
      end
    end
  end
end
