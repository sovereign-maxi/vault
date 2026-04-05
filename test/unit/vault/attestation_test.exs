defmodule Vault.AttestationTest do
  use ExUnit.Case, async: true

  alias Vault.{Attestation, Snapshot}

  setup do
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
    guardian_id = binary_part(:crypto.hash(:sha256, pub), 0, 16)
    snapshot = Snapshot.from_values(total_held_sats: 100_000, outstanding_sats: 50_000)

    {:ok, guardian_id: guardian_id, priv: priv, pub: pub, snapshot: snapshot}
  end

  describe "create/2" do
    test "creates a signed attestation", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)

      assert att.guardian_id == ctx.guardian_id
      assert att.snapshot_id == ctx.snapshot.id
      assert att.total_held_sats == 100_000
      assert att.outstanding_sats == 50_000
      assert byte_size(att.signature) > 0
      assert %DateTime{} = att.created_at
    end
  end

  describe "verify/2" do
    test "verifies a valid signature", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)
      assert {:ok, ^att} = Attestation.verify(att, ctx.pub)
    end

    test "rejects invalid signature", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)

      {other_pub, _other_priv} = :crypto.generate_key(:eddsa, :ed25519)
      assert {:error, :invalid_signature} = Attestation.verify(att, other_pub)
    end

    test "rejects tampered attestation", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)
      tampered = %{att | total_held_sats: 999_999}
      assert {:error, :invalid_signature} = Attestation.verify(tampered, ctx.pub)
    end

    test "rejects tampered outstanding", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)
      tampered = %{att | outstanding_sats: 0}
      assert {:error, :invalid_signature} = Attestation.verify(tampered, ctx.pub)
    end
  end

  describe "matches_snapshot?/2" do
    test "returns true for matching snapshot", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)
      assert Attestation.matches_snapshot?(att, ctx.snapshot)
    end

    test "returns false for different snapshot", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)
      other_snap = Snapshot.from_values(total_held_sats: 999)
      refute Attestation.matches_snapshot?(att, other_snap)
    end
  end

  describe "canonical_bytes/1" do
    test "produces deterministic output", ctx do
      att = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)
      bytes1 = Attestation.canonical_bytes(att)
      bytes2 = Attestation.canonical_bytes(att)
      assert bytes1 == bytes2
    end

    test "different values produce different bytes", ctx do
      att1 = Attestation.create({ctx.guardian_id, ctx.priv}, ctx.snapshot)

      other_snap = Snapshot.from_values(total_held_sats: 999, outstanding_sats: 111)
      att2 = Attestation.create({ctx.guardian_id, ctx.priv}, other_snap)

      refute Attestation.canonical_bytes(att1) == Attestation.canonical_bytes(att2)
    end
  end
end
