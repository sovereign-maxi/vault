defmodule Vault.DetectorTest do
  use ExUnit.Case, async: true

  alias Vault.{Detector, Snapshot}

  defp snap(held, outstanding) do
    Snapshot.from_values(total_held: held, outstanding: outstanding)
  end

  describe "evaluate/1" do
    test "healthy when ratio >= 1.01" do
      assert Detector.evaluate(snap(102, 100)) == :healthy
      assert Detector.evaluate(snap(200, 100)) == :healthy
    end

    test "warning when ratio >= 1.0 and < 1.01" do
      assert Detector.evaluate(snap(100, 100)) == :warning
      assert Detector.evaluate(snap(1005, 1000)) == :warning
    end

    test "deficit when ratio >= 0.95 and < 1.0" do
      assert Detector.evaluate(snap(99, 100)) == :deficit
      assert Detector.evaluate(snap(95, 100)) == :deficit
    end

    test "critical_deficit when ratio < 0.95" do
      assert Detector.evaluate(snap(94, 100)) == :critical_deficit
      assert Detector.evaluate(snap(50, 100)) == :critical_deficit
      assert Detector.evaluate(snap(0, 100)) == :critical_deficit
    end

    test "classification is exact at extreme magnitudes (no float rounding)" do
      # 2^60 — float64 cannot distinguish ±100 at this magnitude, so a
      # float ratio rounds to exactly 1.0 and would read :warning.
      outstanding = 1_152_921_504_606_846_976
      assert Detector.evaluate(snap(outstanding - 100, outstanding)) == :deficit
      assert Detector.evaluate(snap(outstanding, outstanding)) == :warning
      assert Detector.evaluate(snap(outstanding + 100, outstanding)) == :warning
    end

    test "healthy when no outstanding liabilities" do
      assert Detector.evaluate(snap(0, 0)) == :healthy
    end

    test "healthy when ratio is infinity" do
      assert Detector.evaluate(snap(100, 0)) == :healthy
    end
  end

  describe "evaluate_transition/2" do
    test "unchanged when status stays the same" do
      {status, transition} = Detector.evaluate_transition(snap(200, 100), :healthy)
      assert status == :healthy
      assert transition == :unchanged
    end

    test "degraded when status worsens" do
      {status, transition} = Detector.evaluate_transition(snap(99, 100), :healthy)
      assert status == :deficit
      assert transition == :degraded
    end

    test "recovered when status improves" do
      {status, transition} = Detector.evaluate_transition(snap(200, 100), :deficit)
      assert status == :healthy
      assert transition == :recovered
    end

    test "degraded from warning to deficit" do
      {status, transition} = Detector.evaluate_transition(snap(99, 100), :warning)
      assert status == :deficit
      assert transition == :degraded
    end

    test "degraded from deficit to critical" do
      {status, transition} = Detector.evaluate_transition(snap(50, 100), :deficit)
      assert status == :critical_deficit
      assert transition == :degraded
    end

    test "recovered from critical to deficit" do
      {status, transition} = Detector.evaluate_transition(snap(96, 100), :critical_deficit)
      assert status == :deficit
      assert transition == :recovered
    end
  end

  describe "problematic?/1" do
    test "healthy is not problematic" do
      refute Detector.problematic?(:healthy)
    end

    test "warning is not problematic" do
      refute Detector.problematic?(:warning)
    end

    test "deficit is problematic" do
      assert Detector.problematic?(:deficit)
    end

    test "critical_deficit is problematic" do
      assert Detector.problematic?(:critical_deficit)
    end
  end
end
