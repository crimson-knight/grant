require "../../spec_helper"

class RoleProbe < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table role_probes
  column id : Int64, primary: true
end

describe Grant::ConnectionManagement do
  describe "#connected_to" do
    it "selects a role from a two-entry map" do
      RoleProbe.connected_to(database: {writing: CURRENT_ADAPTER, reading: CURRENT_ADAPTER}, role: :reading) do
        RoleProbe.connected_to?(role: :reading).should be_true
      end
    end

    context "at the boundary: one implicit role or one selector" do
      it "infers the only key and matches the current role" do
        RoleProbe.connected_to(database: {:writing => CURRENT_ADAPTER}) do
          RoleProbe.connected_to?(role: :writing).should be_true
          RoleProbe.connected_to?(role: :reading).should be_false
        end
      end
    end

    context "just past the boundary: zero or two implicit choices and unknown roles" do
      it "refuses an empty map, an ambiguous map and a missing named role" do
        expect_raises(ArgumentError, /\Aconnected_to\(database: \{\.\.\.\}\) with 0 roles needs role: to pick one of \z/) { RoleProbe.connected_to(database: {} of Symbol => String) { true } }
        expect_raises(ArgumentError, /\Aconnected_to\(database: \{\.\.\.\}\) with 2 roles needs role: to pick one of writing, reading\z/) { RoleProbe.connected_to(database: {writing: CURRENT_ADAPTER, reading: CURRENT_ADAPTER}) { true } }
        expect_raises(ArgumentError, /\Aconnected_to\(database:\) has no connection for role :reading; it names writing\z/) { RoleProbe.connected_to(database: {writing: CURRENT_ADAPTER}, role: :reading) { true } }
      end

      it "requires a role or shard in a predicate" do
        expect_raises(ArgumentError, /\Aconnected_to\? needs a role or a shard\z/) { RoleProbe.connected_to? }
      end
    end
  end

  describe "#connection_config" do
    it "accepts the declared interval types" do
      RoleProbe.connection_config(replica_lag_threshold: 2.seconds, health_check_interval: 1.second)
      RoleProbe.replica_lag_threshold.should eq(2.seconds)
      RoleProbe.health_check_interval.should eq(1.second)
    end

    context "at the boundary: Int32 counts and zero intervals" do
      it "retains both ends of the count type" do
        previous = RoleProbe.connection_switch_wait_period
        begin
          [Int32::MIN, Int32::MAX].each do |value|
            RoleProbe.connection_config(failover_retry_attempts: value, connection_switch_wait_period: value)
            RoleProbe.failover_retry_attempts.should eq(value)
            RoleProbe.connection_switch_wait_period.should eq(value)
          end
          RoleProbe.connection_config(replica_lag_threshold: Time::Span.zero, health_check_interval: Time::Span.zero)
          RoleProbe.health_check_interval.should eq(Time::Span.zero)
        ensure
          RoleProbe.connection_switch_wait_period = previous
        end
      end
    end

    context "just past the boundary: wrong option, nil interval or wider integer" do
      it "reports the exact expected type for all four options" do
        expect_raises(ArgumentError, /\Areplica_lag_threshold must be a Time::Span\z/) { RoleProbe.connection_config(replica_lag_threshold: nil) }
        expect_raises(ArgumentError, /\Ahealth_check_interval must be a Time::Span\z/) { RoleProbe.connection_config(health_check_interval: 0) }
        expect_raises(ArgumentError, /\Afailover_retry_attempts must be an Int32\z/) { RoleProbe.connection_config(failover_retry_attempts: 2_147_483_648_i64) }
        expect_raises(ArgumentError, /\Aconnection_switch_wait_period must be an Int32\z/) { RoleProbe.connection_config(connection_switch_wait_period: -2_147_483_649_i64) }
        expect_raises(ArgumentError, /\AUnknown connection config option: missing\z/) { RoleProbe.connection_config(missing: 0) }
      end
    end
  end
end

describe Grant::PQ::ConnInfo do
  describe "#from_conninfo_string" do
    it "accepts one key and value without opening a connection" do
      Grant::PQ::ConnInfo.from_conninfo_string("host=localhost").host.should eq("localhost")
    end

    context "at the boundary: empty parameters and supported mode names" do
      it "uses defaults or accepts each explicit mode" do
        Grant::PQ::ConnInfo.from_conninfo_string("").should be_a(Grant::PQ::ConnInfo)
        %w[disable allow prefer require verify-ca verify-full].each do |mode|
          Grant::PQ::ConnInfo.new(host: "localhost", sslmode: mode).sslmode.to_s.should eq(mode)
        end
      end
    end

    context "just past the boundary: missing separator or unsupported mode" do
      it "reports the offending parameter or mode" do
        expect_raises(ArgumentError, /\Ainvalid paramater: host\z/) { Grant::PQ::ConnInfo.from_conninfo_string("host") }
        expect_raises(ArgumentError, /\Asslmode other not supported\z/) { Grant::PQ::ConnInfo.new(host: "localhost", sslmode: "other") }
      end
    end
  end
end
