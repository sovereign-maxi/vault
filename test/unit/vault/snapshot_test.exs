defmodule Vault.SnapshotTest do
  use ExUnit.Case, async: true

  alias Vault.Snapshot

  describe "capture/1" do
    test "captures from a source module" do
      snap = Snapshot.capture(Vault.TestSource)

      assert snap.total_held_sats == 100_000
      assert snap.total_issued_sats == 80_000
      assert snap.total_redeemed_sats == 30_000
      assert snap.outstanding_sats == 50_000
      assert snap.reserve_ratio == 2.0
      assert snap.asset_ids == ["keyset-abc", "keyset-def"]
      assert snap.metadata.epoch_id == 1
      assert %DateTime{} = snap.captured_at
      assert is_binary(snap.id) and byte_size(snap.id) == 32
    end

    test "captures with zero liabilities" do
      snap = Snapshot.capture(Vault.EmptySource)

      assert snap.total_held_sats == 0
      assert snap.outstanding_sats == 0
      assert snap.reserve_ratio == :infinity
    end

    test "captures deficit state" do
      snap = Snapshot.capture(Vault.DeficitSource)

      assert snap.total_held_sats == 40_000
      assert snap.outstanding_sats == 50_000
      assert snap.reserve_ratio == 0.8
    end
  end

  describe "from_values/1" do
    test "creates snapshot from explicit values" do
      snap = Snapshot.from_values(total_held_sats: 10_000, outstanding_sats: 5_000)

      assert snap.total_held_sats == 10_000
      assert snap.outstanding_sats == 5_000
      assert snap.reserve_ratio == 2.0
    end

    test "defaults outstanding to held" do
      snap = Snapshot.from_values(total_held_sats: 10_000)
      assert snap.outstanding_sats == 10_000
      assert snap.reserve_ratio == 1.0
    end

    test "accepts metadata" do
      snap = Snapshot.from_values(total_held_sats: 100, metadata: %{epoch_id: 99})
      assert snap.metadata.epoch_id == 99
    end

    test "accepts custom captured_at" do
      dt = ~U[2025-01-01 00:00:00Z]
      snap = Snapshot.from_values(total_held_sats: 100, captured_at: dt)
      assert snap.captured_at == dt
    end
  end

  describe "solvent?/1" do
    test "returns true when reserves cover liabilities" do
      snap = Snapshot.from_values(total_held_sats: 100, outstanding_sats: 50)
      assert Snapshot.solvent?(snap)
    end

    test "returns true when exactly equal" do
      snap = Snapshot.from_values(total_held_sats: 100, outstanding_sats: 100)
      assert Snapshot.solvent?(snap)
    end

    test "returns false when in deficit" do
      snap = Snapshot.from_values(total_held_sats: 50, outstanding_sats: 100)
      refute Snapshot.solvent?(snap)
    end
  end

  describe "deficit_sats/1" do
    test "returns 0 when solvent" do
      snap = Snapshot.from_values(total_held_sats: 100, outstanding_sats: 50)
      assert Snapshot.deficit_sats(snap) == 0
    end

    test "returns deficit amount" do
      snap = Snapshot.from_values(total_held_sats: 50, outstanding_sats: 100)
      assert Snapshot.deficit_sats(snap) == 50
    end
  end

  describe "surplus_sats/1" do
    test "returns surplus amount" do
      snap = Snapshot.from_values(total_held_sats: 100, outstanding_sats: 50)
      assert Snapshot.surplus_sats(snap) == 50
    end

    test "returns 0 when in deficit" do
      snap = Snapshot.from_values(total_held_sats: 50, outstanding_sats: 100)
      assert Snapshot.surplus_sats(snap) == 0
    end
  end

  describe "id generation" do
    test "different timestamps produce different IDs" do
      s1 =
        Snapshot.from_values(total_held_sats: 100, captured_at: ~U[2025-01-01 00:00:00.000000Z])

      s2 =
        Snapshot.from_values(total_held_sats: 100, captured_at: ~U[2025-01-01 00:00:01.000000Z])

      assert s1.id != s2.id
    end

    test "different epoch_ids produce different IDs" do
      s1 = Snapshot.from_values(total_held_sats: 100, metadata: %{epoch_id: 1})
      s2 = Snapshot.from_values(total_held_sats: 100, metadata: %{epoch_id: 2})
      assert s1.id != s2.id
    end
  end
end
