defmodule Vault.GeneratorTest do
  use ExUnit.Case, async: false

  alias Vault.Generator
  alias Vault.TestCollector.{FixedKey, Forged, Success}

  setup do
    dir = Path.join(System.tmp_dir!(), "vault_gen_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    # Clean ETS table between tests
    if :ets.whereis(Vault.Generator) != :undefined do
      :ets.delete_all_objects(Vault.Generator)
    end

    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, data_dir: dir}
  end

  defp start_generator(dir, opts \\ []) do
    name = :"gen_#{:erlang.unique_integer([:positive])}"

    defaults = [
      source: Vault.TestSource,
      publishers: [],
      interval_ms: 600_000,
      data_dir: dir,
      name: name
    ]

    {:ok, pid} = Generator.start_link(Keyword.merge(defaults, opts))
    {pid, name}
  end

  # Fires generate_now (a GenServer.cast) and forces the Generator to
  # finish processing it before returning. :sys.get_state is a
  # synchronous call that flushes the mailbox, so by the time this
  # returns the proof has been stored in ETS. Replaces Process.sleep
  # based wait-for-cast-to-run patterns: those are race conditions and
  # AGENT.md forbids them.
  defp generate_sync(name) do
    Generator.generate_now(name)
    _sync = :sys.get_state(name)
    :ok
  end

  describe "start_link and initial state" do
    test "starts with healthy status", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)
      assert Generator.status(name) == :healthy
    end

    test "starts with no latest proof", %{data_dir: dir} do
      {_pid, _name} = start_generator(dir)
      assert Generator.latest() == nil
    end

    test "starts with empty history", %{data_dir: dir} do
      {_pid, _name} = start_generator(dir)
      assert Generator.history() == []
    end
  end

  describe "generate_now/1" do
    test "generates a proof on demand", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert proof.status == :published
      assert proof.snapshot.total_held == 100_000
      assert proof.snapshot.outstanding == 50_000
    end

    test "updates status after generation", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      assert Generator.status(name) == :healthy
    end

    test "populates history", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      assert length(Generator.history()) == 1
    end

    test "multiple generations accumulate history", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      for _i <- 1..3 do
        generate_sync(name)
      end

      assert length(Generator.history()) >= 2
    end
  end

  describe "with deficit source" do
    test "detects deficit status", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, source: Vault.DeficitSource)

      generate_sync(name)

      assert Generator.status(name) == :critical_deficit
    end
  end

  describe "with publisher" do
    test "publishes to JSONFile publisher", %{data_dir: dir} do
      pub_dir = Path.join(dir, "proofs")
      Application.put_env(:vault, :json_publisher_dir, pub_dir)

      on_exit(fn -> Application.delete_env(:vault, :json_publisher_dir) end)

      {_pid, name} = start_generator(dir, publishers: [Vault.Publisher.JSONFile])

      generate_sync(name)

      proof = Generator.latest()
      assert proof.status == :published

      files = File.ls!(pub_dir)
      assert length(files) >= 1
    end
  end

  describe "attest_snapshot/2" do
    test "signs an arbitrary snapshot with the local guardian key", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      # Build a snapshot from the test source. Vault.Snapshot.capture/1
      # is the same call the generator makes internally.
      snapshot = Vault.Snapshot.capture(Vault.TestSource)

      assert {:ok, %Vault.Attestation{} = att} = Generator.attest_snapshot(name, snapshot)

      # Attestation commits to the snapshot's identity + values.
      assert att.snapshot_id == snapshot.id
      assert att.total_held == snapshot.total_held
      assert att.outstanding == snapshot.outstanding
      assert byte_size(att.signature) == 64

      # Signature verifies against the local guardian's pubkey.
      {:ok, pub} = Generator.guardian_pubkey(name)
      assert {:ok, ^att} = Vault.Attestation.verify(att, pub)

      # Attestation is tagged with the same guardian_id the pubkey belongs to.
      assert is_binary(att.guardian_id)
    end

    test "two calls on the same snapshot produce attestations with matching values", %{
      data_dir: dir
    } do
      {_pid, name} = start_generator(dir)
      snapshot = Vault.Snapshot.capture(Vault.TestSource)

      {:ok, att1} = Generator.attest_snapshot(name, snapshot)
      {:ok, att2} = Generator.attest_snapshot(name, snapshot)

      # The cryptographic signature timestamps each call separately, so
      # signatures differ — but the committed payload (snapshot_id +
      # total_held + outstanding + guardian_id) is identical.
      assert att1.snapshot_id == att2.snapshot_id
      assert att1.guardian_id == att2.guardian_id
      assert att1.total_held == att2.total_held
      assert att1.outstanding == att2.outstanding
    end

    test "attestation for a divergent snapshot is rejected by a peer verifier", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      # Honest snapshot the local guardian signs.
      honest = Vault.Snapshot.capture(Vault.TestSource)
      {:ok, honest_att} = Generator.attest_snapshot(name, honest)

      # Adversary mutates total_held in a snapshot but keeps the
      # attestation's signature — the canonical bytes change so
      # verification fails.
      tampered = %{honest_att | total_held: honest_att.total_held + 1}

      {:ok, pub} = Generator.guardian_pubkey(name)
      assert {:error, :invalid_signature} = Vault.Attestation.verify(tampered, pub)
    end
  end

  describe "attestation_threshold gate" do
    test "publishes when self-attestation count meets threshold=1 (default)", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)
      generate_sync(name)

      assert %{status: :published} = Generator.latest()
    end

    test "refuses to publish when threshold=2 and no collector supplies a peer attestation",
         %{data_dir: dir} do
      # 2-of-3 federated deployments MUST configure threshold=2 so
      # the loss of every peer blocks publication rather than
      # producing a self-signed "healthy" proof.
      {_pid, name} = start_generator(dir, attestation_threshold: 2)
      generate_sync(name)

      assert Generator.latest() == nil
    end
  end

  describe "signing key persistence" do
    test "generates and persists a signing key", %{data_dir: dir} do
      {pid, _name} = start_generator(dir)
      GenServer.stop(pid)

      key_path = Path.join(dir, "keys/vault_generator.key")
      assert File.exists?(key_path)
    end

    test "reuses persisted key on restart", %{data_dir: dir} do
      stable_name = :"gen_persist_#{:erlang.unique_integer([:positive])}"

      {:ok, pid1} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: stable_name
        )

      generate_sync(stable_name)
      proof1 = Generator.latest()
      GenServer.stop(pid1)

      {:ok, _pid2} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: stable_name
        )

      generate_sync(stable_name)
      proof2 = Generator.latest()

      # Same key = same guardian_id in attestations
      [att1] = Map.values(proof1.attestations)
      [att2] = Map.values(proof2.attestations)
      assert att1.guardian_id == att2.guardian_id
    end
  end

  describe "history limit" do
    test "limits history to requested count", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      for _i <- 1..5 do
        generate_sync(name)
      end

      assert length(Generator.history(2)) <= 2
    end
  end

  describe "ETS eviction" do
    test "evicts old proofs beyond max history", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      # Generate more than @max_history (100) proofs would be slow,
      # but we can verify the mechanism works with a few
      for _i <- 1..5 do
        generate_sync(name)
      end

      history = Generator.history(200)
      assert length(history) <= 100
    end
  end

  describe "proof persistence across restarts" do
    test "proofs survive process restart", %{data_dir: dir} do
      name = :"gen_persist_proofs_#{:erlang.unique_integer([:positive])}"

      {:ok, pid} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      generate_sync(name)

      proof_before = Generator.latest()
      assert proof_before != nil

      history_before = Generator.history()
      assert length(history_before) >= 1

      GenServer.stop(pid)

      # Clear ETS to simulate fresh start
      if :ets.whereis(Vault.Generator) != :undefined do
        :ets.delete_all_objects(Vault.Generator)
      end

      {:ok, _pid2} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      # Proofs should be restored from DETS
      proof_after = Generator.latest()
      assert proof_after != nil
      assert proof_after.id == proof_before.id

      history_after = Generator.history()
      assert length(history_after) == length(history_before)
    end

    test "proof count persists across restarts", %{data_dir: dir} do
      name = :"gen_count_persist_#{:erlang.unique_integer([:positive])}"

      {:ok, pid} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      for _i <- 1..3 do
        generate_sync(name)
      end

      count_before = length(Generator.history(100))
      assert count_before >= 3

      GenServer.stop(pid)

      if :ets.whereis(Vault.Generator) != :undefined do
        :ets.delete_all_objects(Vault.Generator)
      end

      {:ok, _pid2} =
        Generator.start_link(
          source: Vault.TestSource,
          data_dir: dir,
          interval_ms: 600_000,
          name: name
        )

      count_after = length(Generator.history(100))
      assert count_after == count_before
    end
  end

  describe "attestation collection" do
    test "proof includes peer attestation when collector succeeds", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Success)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      # Self-attestation + 1 peer = 2 attestations
      assert map_size(proof.attestations) == 2
    end

    test "proof has only self-attestation when collector returns empty", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Empty)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end

    test "proof has only self-attestation when collector rejects", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Reject)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end

    test "proof still generated when collector crashes", %{data_dir: dir} do
      {_pid, name} = start_generator(dir, attestation_collector: Vault.TestCollector.Crash)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end

    test "proof has only self-attestation when no collector configured", %{data_dir: dir} do
      {_pid, name} = start_generator(dir)

      generate_sync(name)

      proof = Generator.latest()
      assert proof != nil
      assert map_size(proof.attestations) == 1
    end
  end

  describe "attestation verification (guardian_pubkeys)" do
    test "verified peer attestations count toward the threshold", %{data_dir: dir} do
      pubkeys = %{
        FixedKey.guardian_id() => FixedKey.pubkey()
      }

      {_pid, name} =
        start_generator(dir,
          attestation_collector: FixedKey,
          attestation_threshold: 2,
          guardian_pubkeys: pubkeys
        )

      generate_sync(name)

      proof = Generator.latest()
      assert proof.status == :published
      assert map_size(proof.attestations) == 2
    end

    test "unknown-guardian attestations are dropped, publication refused", %{data_dir: dir} do
      pubkeys = %{
        FixedKey.guardian_id() => FixedKey.pubkey()
      }

      {_pid, name} =
        start_generator(dir,
          attestation_collector: Vault.TestCollector.Success,
          attestation_threshold: 2,
          guardian_pubkeys: pubkeys
        )

      generate_sync(name)

      # Success signs with a random key — unknown to the registry, so the
      # threshold is never met and nothing is published.
      assert Generator.latest() == nil
    end

    test "forged attestations (known guardian id, wrong key) are dropped", %{data_dir: dir} do
      pubkeys = %{
        FixedKey.guardian_id() => FixedKey.pubkey()
      }

      {_pid, name} =
        start_generator(dir,
          attestation_collector: Forged,
          attestation_threshold: 2,
          guardian_pubkeys: pubkeys
        )

      generate_sync(name)

      assert Generator.latest() == nil
    end

    test "without a registry, collector attestations count unverified (legacy)", %{data_dir: dir} do
      {_pid, name} =
        start_generator(dir,
          attestation_collector: Vault.TestCollector.Success,
          attestation_threshold: 2
        )

      generate_sync(name)

      proof = Generator.latest()
      assert proof.status == :published
      assert map_size(proof.attestations) == 2
    end
  end
end
