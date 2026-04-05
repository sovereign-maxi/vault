defmodule Vault.ProofTest do
  use ExUnit.Case, async: true

  alias Vault.{Attestation, Proof, Snapshot}

  setup do
    snapshot = Snapshot.from_values(total_held_sats: 100_000, outstanding_sats: 50_000)
    {:ok, snapshot: snapshot}
  end

  describe "new/1" do
    test "creates proof in assembling status", %{snapshot: snap} do
      proof = Proof.new(snap)

      assert proof.id == snap.id
      assert proof.snapshot == snap
      assert proof.status == :assembling
      assert proof.attestations == %{}
      assert proof.threshold_signature == nil
    end
  end

  describe "add_attestation/2" do
    test "adds attestation to proof", %{snapshot: snap} do
      proof = Proof.new(snap)
      {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
      gid = binary_part(:crypto.hash(:sha256, pub), 0, 16)
      att = Attestation.create({gid, priv}, snap)

      updated_proof = Proof.add_attestation(proof, att)
      assert map_size(updated_proof.attestations) == 1
      assert Map.has_key?(updated_proof.attestations, gid)
    end

    test "deduplicates by guardian_id", %{snapshot: snap} do
      proof = Proof.new(snap)
      {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
      gid = binary_part(:crypto.hash(:sha256, pub), 0, 16)

      att1 = Attestation.create({gid, priv}, snap)
      att2 = Attestation.create({gid, priv}, snap)

      deduped = proof |> Proof.add_attestation(att1) |> Proof.add_attestation(att2)
      assert map_size(deduped.attestations) == 1
    end

    test "accepts multiple guardians", %{snapshot: snap} do
      multi_proof =
        Enum.reduce(1..3, Proof.new(snap), fn _i, p ->
          {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
          gid = binary_part(:crypto.hash(:sha256, pub), 0, 16)
          att = Attestation.create({gid, priv}, snap)
          Proof.add_attestation(p, att)
        end)

      assert map_size(multi_proof.attestations) == 3
    end
  end

  describe "sufficient_attestations?/2" do
    test "returns true when threshold met", %{snapshot: snap} do
      attested_proof =
        Enum.reduce(1..2, Proof.new(snap), fn _i, p ->
          {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)
          gid = binary_part(:crypto.hash(:sha256, pub), 0, 16)
          Proof.add_attestation(p, Attestation.create({gid, priv}, snap))
        end)

      assert Proof.sufficient_attestations?(attested_proof, 2)
      refute Proof.sufficient_attestations?(attested_proof, 3)
    end
  end

  describe "transition/2" do
    test "assembling -> signing", %{snapshot: snap} do
      proof = Proof.new(snap)
      assert {:ok, proof} = Proof.transition(proof, :signing)
      assert proof.status == :signing
    end

    test "signing -> published", %{snapshot: snap} do
      {:ok, signing} = Proof.transition(Proof.new(snap), :signing)
      {:ok, published} = Proof.transition(signing, :published)
      assert published.status == :published
      assert %DateTime{} = published.published_at
    end

    test "signing -> failed", %{snapshot: snap} do
      {:ok, signing} = Proof.transition(Proof.new(snap), :signing)
      {:ok, failed} = Proof.transition(signing, :failed)
      assert failed.status == :failed
    end

    test "assembling -> failed", %{snapshot: snap} do
      {:ok, failed} = Proof.transition(Proof.new(snap), :failed)
      assert failed.status == :failed
    end

    test "invalid transitions rejected", %{snapshot: snap} do
      proof = Proof.new(snap)
      assert {:error, :invalid_transition} = Proof.transition(proof, :published)

      {:ok, published} =
        proof |> Proof.transition(:signing) |> elem(1) |> Proof.transition(:published)

      assert {:error, :invalid_transition} = Proof.transition(published, :assembling)
    end
  end

  describe "published?/1" do
    test "returns true only when published", %{snapshot: snap} do
      proof = Proof.new(snap)
      refute Proof.published?(proof)

      {:ok, signing} = Proof.transition(proof, :signing)
      refute Proof.published?(signing)

      {:ok, published} = Proof.transition(signing, :published)
      assert Proof.published?(published)
    end
  end

  describe "canonical_bytes/1" do
    test "produces deterministic output", %{snapshot: snap} do
      proof = Proof.new(snap)
      assert Proof.canonical_bytes(proof) == Proof.canonical_bytes(proof)
    end

    test "different snapshots produce different bytes" do
      s1 = Snapshot.from_values(total_held_sats: 100, outstanding_sats: 50)
      s2 = Snapshot.from_values(total_held_sats: 200, outstanding_sats: 50)

      refute Proof.canonical_bytes(Proof.new(s1)) == Proof.canonical_bytes(Proof.new(s2))
    end

    test "returns 32 bytes (SHA256)", %{snapshot: snap} do
      bytes = Proof.canonical_bytes(Proof.new(snap))
      assert byte_size(bytes) == 32
    end
  end
end
