# The parent spec checks the compiler's deprecation diagnostic. This process
# also isolates the global switch wait and the per-database retry settings.
require "spec"
require "../../src/grant"

class LegacyConnectionProbe < Grant::Base
  connects_to database: "legacy_config"
  table legacy_connection_probes
  column id : Int64, primary: true
end

describe Grant::ConnectionManagement::ClassMethods do
  describe "#connection_config" do
    it "accepts one named interval and all four options together" do
      LegacyConnectionProbe.connection_config(replica_lag_threshold: 5.seconds)
      LegacyConnectionProbe.replica_lag_threshold.should eq(5.seconds)
      LegacyConnectionProbe.connection_config(
        replica_lag_threshold: 2.seconds,
        health_check_interval: 1.second,
        failover_retry_attempts: 4,
        connection_switch_wait_period: 20
      )
      LegacyConnectionProbe.replica_lag_threshold.should eq(2.seconds)
      LegacyConnectionProbe.health_check_interval.should eq(1.second)
      LegacyConnectionProbe.failover_retry_attempts.should eq(4)
      LegacyConnectionProbe.connection_switch_wait_period.should eq(20)
    end

    context "at the boundary: Int32 counts and zero intervals" do
      it "retains both signed endpoints and both zero durations" do
        [Int32::MIN, Int32::MAX].each do |value|
          LegacyConnectionProbe.connection_config(failover_retry_attempts: value, connection_switch_wait_period: value)
          LegacyConnectionProbe.failover_retry_attempts.should eq(value)
          LegacyConnectionProbe.connection_switch_wait_period.should eq(value)
        end
        LegacyConnectionProbe.connection_config(replica_lag_threshold: Time::Span.zero, health_check_interval: Time::Span.zero)
        LegacyConnectionProbe.replica_lag_threshold.should eq(Time::Span.zero)
        LegacyConnectionProbe.health_check_interval.should eq(Time::Span.zero)
      end
    end

    context "just past the boundary: wrong option, nil interval or wider integer" do
      it "reports the exact expected type for all four options" do
        expect_raises(ArgumentError, /\Areplica_lag_threshold must be a Time::Span\z/) { LegacyConnectionProbe.connection_config(replica_lag_threshold: nil) }
        expect_raises(ArgumentError, /\Ahealth_check_interval must be a Time::Span\z/) { LegacyConnectionProbe.connection_config(health_check_interval: 0) }
        [-2_147_483_649_i64, 2_147_483_648_i64].each do |value|
          expect_raises(ArgumentError, /\Afailover_retry_attempts must be an Int32\z/) { LegacyConnectionProbe.connection_config(failover_retry_attempts: value) }
          expect_raises(ArgumentError, /\Aconnection_switch_wait_period must be an Int32\z/) { LegacyConnectionProbe.connection_config(connection_switch_wait_period: value) }
        end
        expect_raises(ArgumentError, /\AUnknown connection config option: missing\z/) { LegacyConnectionProbe.connection_config(missing: 0) }
      end
    end
  end
end
