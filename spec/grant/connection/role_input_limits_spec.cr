require "../../spec_helper"
require "../../support/crystal_compiler"

class RoleProbe < Grant::Base
  connection {{ (env("CURRENT_ADAPTER") || "sqlite").id }}
  table role_probes
  column id : Int64, primary: true
end

# Use a separate database name so the settings never reach the suite's pool.
class ConfiguredRoleProbe < Grant::Base
  connects_to database: "configured_roles"
  table configured_role_probes
  column id : Int64, primary: true

  def self.apply_limits(interval : Time::Span, count : Int32) : Nil
    configure_connection(
      replica_lag_threshold: interval,
      health_check_interval: interval,
      failover_retry_attempts: count,
      connection_switch_wait_period: count
    )
  end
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

  describe "#configure_connection" do
    it "accepts all four interval and count options" do
      previous = ConfiguredRoleProbe.connection_switch_wait_period
      begin
        ConfiguredRoleProbe.apply_limits(5.seconds, 4)
        ConfiguredRoleProbe.replica_lag_threshold.should eq(5.seconds)
        ConfiguredRoleProbe.health_check_interval.should eq(5.seconds)
        ConfiguredRoleProbe.failover_retry_attempts.should eq(4)
        ConfiguredRoleProbe.connection_switch_wait_period.should eq(4)
      ensure
        ConfiguredRoleProbe.connection_switch_wait_period = previous
      end
    end

    context "at the boundary: Int32 counts and zero intervals" do
      it "retains both ends of the count type and both zero intervals" do
        previous = ConfiguredRoleProbe.connection_switch_wait_period
        begin
          [Int32::MIN, Int32::MAX].each do |value|
            ConfiguredRoleProbe.apply_limits(Time::Span.zero, value)
            ConfiguredRoleProbe.failover_retry_attempts.should eq(value)
            ConfiguredRoleProbe.connection_switch_wait_period.should eq(value)
            ConfiguredRoleProbe.replica_lag_threshold.should eq(Time::Span.zero)
            ConfiguredRoleProbe.health_check_interval.should eq(Time::Span.zero)
          end
        ensure
          ConfiguredRoleProbe.connection_switch_wait_period = previous
        end
      end
    end

    context "just past the boundary: invalid options on the legacy runtime API" do
      it "warns callers to migrate and preserves the exact runtime errors" do
        # The replacement macro checks options at compile time. Compile a
        # consumer separately to assert both the warning and the runtime contract.
        source = File.expand_path("../../support/legacy_connection_config_probe.cr", __DIR__)
        diagnostics = IO::Memory.new
        results = IO::Memory.new
        arguments = ["run", "--no-color", "--warnings", "all", source, "--", "--no-color"]
        status = Process.run(spec_crystal_compiler, arguments, output: results, error: diagnostics)
        status.success?.should be_true, "#{diagnostics}\n#{results}"
        list_of_warnings = diagnostics.to_s.lines.select(&.starts_with?("Warning:"))
        list_of_warnings.should_not be_empty
        list_of_warnings.uniq.should eq(["Warning: Deprecated LegacyConnectionProbe.connection_config. Use configure_connection instead"])
        results.to_s.lines.should contain("3 examples, 0 failures, 0 errors, 0 pending")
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
